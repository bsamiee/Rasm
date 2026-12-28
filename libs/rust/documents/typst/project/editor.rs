use core::fmt;
use core::mem::DropGuard;
use core::ops::Range;
use std::borrow::Cow;
use std::collections::hash_map::Entry;
use std::sync::{Arc, OnceLock};

use rustc_hash::FxHashMap;
use typst::foundations::Bytes;
use typst_kit::files::{FileLoader, FileStore};
use typst_library::diag::FileResult;
use typst_syntax::{FileId, Source};

use crate::{Project, TypstError};
use crate::files::Storage;
use super::sources::{UTF8_BOM, missing, parse};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone)]
pub struct Editor<F> {
    pub mut(self) base: F,
    overlay: Arc<FxHashMap<FileId, Override>>,
}

impl<F> fmt::Debug for Editor<F> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.debug_struct("Editor").field("overlay", &self.overlay.keys()).finish_non_exhaustive() }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Change<'a> {
    Replace { file: FileId, range: Range<usize>, text: Cow<'a, str> },
    Write { file: FileId, bytes: Option<Bytes> },
    Revert(FileId),
    Move { from: FileId, to: FileId },
}

#[derive(Clone)]
enum Override {
    File(Arc<File>),
    Masked,
    Inherited,
}

impl Override {
    fn resolve(entry: Option<&Self>, id: FileId) -> FileResult<Option<&File>> {
        match entry {
            Some(Self::File(file)) => Ok(Some(file)),
            Some(Self::Masked) => Err(missing(id)),
            Some(Self::Inherited) | None => Ok(None),
        }
    }

    fn source_mut(&mut self, base: &impl Storage, id: FileId) -> FileResult<&mut Source> {
        match self {
            Self::File(file) => Arc::make_mut(file).source_mut(id),
            Self::Masked => Err(missing(id)),
            Self::Inherited => {
                *self = Self::File(Arc::new(File::inherited(base, id)?));
                self.source_mut(base, id)
            }
        }
    }
}

#[derive(Debug, Clone)]
enum File {
    Raw { bytes: Bytes, parsed: OnceLock<FileResult<Source>> },
    Edited { source: Source, bom: bool, encoded: OnceLock<Bytes> },
}

impl File {
    fn raw(bytes: Bytes) -> Arc<Self> { Arc::new(Self::Raw { bytes, parsed: OnceLock::new() }) }

    fn inherited(base: &impl Storage, id: FileId) -> FileResult<Self> {
        let (source, bytes) = base.source_file(id);
        let (mut source, bom) = (source?, bytes?.starts_with(UTF8_BOM.as_bytes()));
        locate(id, &mut source);
        Ok(Self::edited(source, bom))
    }

    fn edited(source: Source, bom: bool) -> Self { Self::Edited { source, bom, encoded: OnceLock::new() } }

    fn source(&self, id: FileId) -> FileResult<Source> {
        match self {
            Self::Raw { bytes, parsed } => parsed.get_or_init(|| parse(id, bytes)).clone(),
            Self::Edited { source, .. } => Ok(source.clone()),
        }
    }

    fn bytes(&self) -> Bytes {
        match self {
            Self::Raw { bytes, .. } => bytes.clone(),
            Self::Edited { source, bom, encoded } => encoded.get_or_init(|| match bom {
                true => Bytes::from_string(format!("{UTF8_BOM}{}", source.text())),
                false => Bytes::from_string(source.clone()),
            }).clone(),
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

fn locate(id: FileId, source: &mut Source) {
    _ = (source.id() != id).then(|| *source = Source::new(id, source.text().to_owned()));
}

fn byte_range(source: &Source, range: Range<usize>) -> Result<Range<usize>, TypstError> {
    let lines = source.lines();
    let byte = |offset| lines.utf16_to_byte(offset).filter(|&index| lines.byte_to_utf16(index) == Some(offset));
    byte(range.start).zip(byte(range.end)).filter(|(start, end)| start <= end)
        .map(|(start, end)| start..end)
        .ok_or(TypstError::Utf16Range { file: source.id(), range })
}

impl<F> Editor<F> {
    pub fn ids(&self) -> impl ExactSizeIterator<Item = FileId> + '_ { self.overlay.keys().copied() }

    fn lookup(&self, id: FileId) -> FileResult<Option<&File>> { Override::resolve(self.overlay.get(&id), id) }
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
        files.extend(self.overlay.iter().filter_map(|(&id, file)| matches!(file, Override::File(_)).then_some(id)));
    }

    fn packages(&self) -> &[(typst_syntax::package::PackageSpec, Option<ecow::EcoString>)] { self.base.packages() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<F: Storage> Project<F> {
    #[must_use]
    pub fn editor(&self) -> Project<Editor<&F>> { self.borrowed().into_editor() }

    #[must_use]
    pub fn into_editor(self) -> Project<Editor<F>> { self.map_storage(|base| Editor { base, overlay: Arc::default() }) }

    #[cfg(feature = "ide")]
    pub fn format_utf16(
        &self,
        file: FileId,
        selection: Option<Range<usize>>,
        style: &typstyle_core::Typstyle,
    ) -> Result<Option<Change<'static>>, TypstError> {
        let source = self.files.source(file).map_err(|source| TypstError::Edit { file, source })?;
        let range = selection.map(|range| byte_range(&source, range)).transpose()?.unwrap_or(0..source.text().len());
        let lines = source.lines().clone();
        let typstyle_core::partial::RangeResult { source_range, content } =
            style.format_source_range(source, range).map_err(|source| TypstError::Format { file, source })?;
        let old = &lines.text()[source_range.clone()];
        let prefix = shared_bytes(old.chars(), content.chars());
        Ok((prefix != old.len() || prefix != content.len()).then(|| {
            let mut content = content;
            let suffix = shared_bytes(old[prefix..].chars().rev(), content[prefix..].chars().rev());
            let start = lines.byte_to_utf16(source_range.start + prefix)?;
            let end = lines.byte_to_utf16(source_range.end - suffix)?;
            content.truncate(content.len() - suffix);
            content.drain(..prefix);
            Some(Change::Replace { file, range: start..end, text: Cow::Owned(content) })
        }).flatten())
    }
}

#[cfg(feature = "ide")]
fn shared_bytes(left: impl Iterator<Item = char>, right: impl Iterator<Item = char>) -> usize {
    left.zip(right).map_while(|(a, b)| (a == b).then_some(a.len_utf8())).sum()
}

impl<L: FileLoader + Default> Project<Editor<FileStore<L>>> {
    pub fn revise_files<R>(&mut self, edit: impl FnOnce(&mut L) -> R) -> R { super::revise(&mut self.files.base, edit) }
}

impl<F: Storage> Project<Editor<F>> {
    pub fn edit<R>(&mut self, id: FileId, edit: impl FnOnce(&mut Source) -> R) -> FileResult<R> {
        let Editor { base, overlay } = &mut self.files;
        let file = match Arc::make_mut(overlay).entry(id) {
            Entry::Occupied(entry) => entry.into_mut(),
            Entry::Vacant(entry) => entry.insert(Override::File(Arc::new(File::inherited(base, id)?))),
        };
        let mut source = DropGuard::new(file.source_mut(base, id)?, |source| locate(id, source));
        Ok(edit(&mut source))
    }

    pub fn revise<'a>(&mut self, changes: impl IntoIterator<Item = Change<'a>>) -> Result<(), TypstError> {
        let Editor { base, overlay } = &mut self.files;
        apply(base, overlay, &mut self.main, changes)
    }

    #[cfg(feature = "ide")]
    pub(crate) fn revise_observed<'a>(&mut self, world: &Project<crate::Sources>, changes: impl IntoIterator<Item = Change<'a>>) -> Result<(), TypstError> {
        use typst::World as _;
        use super::sources::Observations;

        let changed = self.main != world.main || self.library() != world.library() || !Arc::ptr_eq(&self.fonts, &world.fonts)
            || self.now != world.now || self.now.date() != world.now.date();
        let Editor { base, overlay } = &mut self.files;
        let observed = Observations::new(base, self.main);
        let stale = changed.then_some(world.main).or_else(|| {
            let current = Editor { base: &observed, overlay: Arc::clone(overlay) };
            world.files.changes(&current).next().map(|(file, _)| file)
        });
        match stale {
            Some(file) => Err(TypstError::Stale { file }),
            None => apply(&observed, overlay, &mut self.main, changes),
        }
    }
}

fn apply<'a>(
    base: &impl Storage,
    overlay: &mut Arc<FxHashMap<FileId, Override>>,
    root: &mut FileId,
    changes: impl IntoIterator<Item = Change<'a>>,
) -> Result<(), TypstError> {
    let mut staged = FxHashMap::default();
    let mut main = *root;
    let failed = |file| move |source| TypstError::Edit { file, source };
    changes.into_iter().try_for_each(|change| {
        match change {
            Change::Replace { file, range, text } => {
                let entry = staged.entry(file).or_insert_with(|| overlay.get(&file).cloned().unwrap_or(Override::Inherited));
                let source = entry.source_mut(base, file).map_err(failed(file))?;
                let Range { start, end } = byte_range(source, range)?;
                _ = match source.text()[..start].ends_with('\r') {
                    true => source.edit(start - '\r'.len_utf8()..end, &format!("\r{text}")),
                    false => source.edit(start..end, &text),
                };
            }
            Change::Write { file, bytes } => drop(staged.insert(file, bytes.map_or(Override::Masked, |bytes| Override::File(File::raw(bytes))))),
            Change::Revert(file) => match overlay.contains_key(&file) {
                true => drop(staged.insert(file, Override::Inherited)),
                false => drop(staged.remove(&file)),
            },
            Change::Move { from, to } if from != to => {
                let file = Override::resolve(staged.get(&from).or_else(|| overlay.get(&from)), from).map_err(failed(from))?;
                let bytes = file.map_or_else(|| base.file(from), |file| Ok(file.bytes())).map_err(failed(from))?;
                staged.extend([(from, Override::Masked), (to, Override::File(File::raw(bytes)))]);
                main = match main {
                    id if id == from => to,
                    id => id,
                };
            }
            Change::Move { .. } => (),
        }
        Ok::<_, TypstError>(())
    })?;
    _ = (!staged.is_empty()).then(|| {
        let overlay = Arc::make_mut(overlay);
        staged.into_iter().for_each(|(id, value)| match value {
            Override::Inherited => drop(overlay.remove(&id)),
            value => drop(overlay.insert(id, value)),
        });
    });
    *root = main;
    Ok(())
}

