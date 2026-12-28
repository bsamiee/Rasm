use core::fmt;
use core::mem::DropGuard;
use core::ops::Range;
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
    overlay: Arc<FxHashMap<FileId, Option<Arc<File>>>>,
}

impl<F> fmt::Debug for Editor<F> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.debug_struct("Editor").field("overlay", &self.overlay.keys()).finish_non_exhaustive() }
}

#[derive(Debug, Clone)]
enum File {
    Raw { bytes: Bytes, parsed: OnceLock<FileResult<Source>> },
    Edited { source: Source, bom: bool, encoded: OnceLock<Bytes> },
}

impl File {
    fn edited(id: FileId, mut source: Source, bom: bool) -> Self {
        locate(id, &mut source);
        Self::Edited { source, bom, encoded: OnceLock::new() }
    }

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

    fn bom(&self) -> bool {
        match self {
            Self::Raw { bytes, .. } => bytes.starts_with(UTF8_BOM.as_bytes()),
            Self::Edited { bom, .. } => *bom,
        }
    }

    fn edit<R>(&mut self, id: FileId, edit: impl FnOnce(&mut Source) -> R) -> FileResult<R> {
        match self {
            Self::Raw { .. } => {
                *self = Self::edited(id, self.source(id)?, self.bom());
                self.edit(id, edit)
            }
            Self::Edited { source, encoded, .. } => {
                drop(encoded.take());
                let mut source = DropGuard::new(source, |source| locate(id, source));
                Ok(edit(&mut source))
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

    fn lookup(&self, id: FileId) -> FileResult<Option<&File>> {
        self.overlay.get(&id).map(|file| file.as_deref().ok_or_else(|| missing(id))).transpose()
    }
}

impl<F: Storage> Storage for Editor<F> {
    fn source(&self, id: FileId) -> FileResult<Source> { self.lookup(id)?.map_or_else(|| self.base.source(id), |file| file.source(id)) }

    fn file(&self, id: FileId) -> FileResult<Bytes> { self.lookup(id)?.map_or_else(|| self.base.file(id), |file| Ok(file.bytes())) }
}

impl<F: Storage> Editor<F> {
    fn inherited(base: &F, id: FileId) -> FileResult<(Source, bool)> {
        Ok((base.source(id)?, base.file(id)?.starts_with(UTF8_BOM.as_bytes())))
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
        selection: impl Into<Option<Range<usize>>>,
        style: &typstyle_core::Typstyle,
    ) -> Result<Option<(Range<usize>, String)>, TypstError> {
        let source = self.files.source(file).map_err(|source| TypstError::Edit { file, source })?;
        let range = selection.into().map(|range| byte_range(&source, range)).transpose()?.unwrap_or(0..source.text().len());
        let lines = source.lines().clone();
        let typstyle_core::partial::RangeResult { source_range, mut content } =
            style.format_source_range(source, range).map_err(|source| TypstError::Format { file, source })?;
        let old = &lines.text()[source_range.clone()];
        Ok((old != content).then(|| {
            let prefix = shared_bytes(old.chars(), content.chars());
            let suffix = shared_bytes(old[prefix..].chars().rev(), content[prefix..].chars().rev());
            let start = lines.byte_to_utf16(source_range.start + prefix)?;
            let end = lines.byte_to_utf16(source_range.end - suffix)?;
            content.truncate(content.len() - suffix);
            content.drain(..prefix);
            Some((start..end, content))
        }).flatten())
    }
}

#[cfg(feature = "ide")]
fn shared_bytes(left: impl Iterator<Item = char>, right: impl Iterator<Item = char>) -> usize {
    left.zip(right).map_while(|(a, b)| (a == b).then_some(a.len_utf8())).sum()
}

impl<L: FileLoader> Project<Editor<FileStore<L>>> {
    pub fn revise_files<R>(&mut self, edit: impl FnOnce(&mut L) -> R) -> R { super::revise(&mut self.files.base, edit) }
}

impl<F: Storage> Project<Editor<F>> {
    pub fn edit<R>(&mut self, id: FileId, edit: impl FnOnce(&mut Source) -> R) -> FileResult<R> {
        let Editor { base, overlay } = &mut self.files;
        let file = match Arc::make_mut(overlay).entry(id) {
            Entry::Occupied(entry) => entry.into_mut(),
            Entry::Vacant(entry) => {
                let (source, bom) = Editor::inherited(base, id)?;
                entry.insert(Some(Arc::new(File::edited(id, source, bom))))
            }
        };
        Arc::make_mut(file.as_mut().ok_or_else(|| missing(id))?).edit(id, edit)
    }

    pub fn edit_utf16(&mut self, id: FileId, edits: impl IntoIterator<Item = (Range<usize>, impl AsRef<str>)>) -> Result<(), TypstError> {
        let mut edits = edits.into_iter().peekable();
        match edits.peek() {
            None => Ok(()),
            Some(_) => {
                let editor = &mut self.files;
                let (source, bom) = editor.lookup(id)
                    .and_then(|file| file.map_or_else(|| Editor::inherited(&editor.base, id), |file| Ok((file.source(id)?, file.bom()))))
                    .map_err(|source| TypstError::Edit { file: id, source })?;
                let source = edits.try_fold(source, |mut source, (range, replacement)| {
                    let Range { start, end } = byte_range(&source, range)?;
                    let replacement = replacement.as_ref();
                    _ = match source.text()[..start].ends_with('\r') {
                        true => source.edit(start - '\r'.len_utf8()..end, &format!("\r{replacement}")),
                        false => source.edit(start..end, replacement),
                    };
                    Ok::<_, TypstError>(source)
                })?;
                Arc::make_mut(&mut editor.overlay).insert(id, Some(Arc::new(File::edited(id, source, bom))));
                Ok(())
            }
        }
    }

    pub fn set_file(&mut self, id: FileId, bytes: impl Into<Option<Bytes>>) {
        let file = bytes.into().map(|bytes| Arc::new(File::Raw { bytes, parsed: OnceLock::new() }));
        Arc::make_mut(&mut self.files.overlay).insert(id, file);
    }

    pub fn revert(&mut self, id: FileId) -> bool {
        self.files.overlay.contains_key(&id) && Arc::make_mut(&mut self.files.overlay).remove(&id).is_some()
    }
}

