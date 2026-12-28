use core::ops::Range;
use std::borrow::Cow;
use std::sync::Arc;

use ecow::EcoString;
use typst::World;
use typst::foundations::Bytes;
use typst_ide::IdeWorld;
use typst_kit::files::FileStore;
use typst_library::diag::FileResult;
use typst_syntax::package::PackageSpec;
use typst_syntax::{FileId, RootedPath, Source};

use crate::files::{Cache, Files, Storage};
use crate::project::editor::byte_range;
use crate::{Change, Project, Sources, TypstError};

// --- [MODULES] -------------------------------------------------------------------------

pub mod bindings;
pub mod selection;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Catalog: Storage {
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>);

    fn packages(&self) -> &[(PackageSpec, Option<EcoString>)] { &[] }
}

struct CompletionCatalog<'catalog, F> {
    base: &'catalog F,
    paths: &'catalog [RootedPath],
    packages: &'catalog [(PackageSpec, Option<EcoString>)],
}

// --- [STORAGE] -------------------------------------------------------------------------

impl<F> Storage for CompletionCatalog<'_, F>
where F: Storage
{
    fn source(&self, id: FileId) -> FileResult<Source> { self.base.source(id) }

    fn file(&self, id: FileId) -> FileResult<Bytes> { self.base.file(id) }

    fn source_file(&self, id: FileId) -> (FileResult<Source>, FileResult<Bytes>) { self.base.source_file(id) }
}

// --- [CATALOGS] ------------------------------------------------------------------------

impl<F> Catalog for CompletionCatalog<'_, F>
where F: Catalog
{
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) {
        let root = current.get().root();
        files.extend(self.paths.iter().filter(|path| path.root() == root).cloned().map(RootedPath::intern));
        self.base.collect_files(current, files);
    }

    fn packages(&self) -> &[(PackageSpec, Option<EcoString>)] { self.packages }
}

impl<F> Catalog for &F
where F: Catalog + ?Sized
{
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) { (*self).collect_files(current, files); }

    fn packages(&self) -> &[(PackageSpec, Option<EcoString>)] { (*self).packages() }
}

impl<F> Catalog for Arc<F>
where F: Catalog + ?Sized
{
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) { (**self).collect_files(current, files); }

    fn packages(&self) -> &[(PackageSpec, Option<EcoString>)] { (**self).packages() }
}

impl Catalog for Cache<Files> {
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) { files.extend(self.loader.memory_files(current.root())); }
}

impl Catalog for FileStore<Files> {
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) { files.extend(self.loader().memory_files(current.root())); }
}

impl Catalog for Sources {
    fn collect_files(&self, _: FileId, files: &mut Vec<FileId>) {
        files.extend(self.dependencies().filter(|(_, file)| file.bytes.is_ok() || file.source.is_some_and(Result::is_ok)).map(|(id, _)| id));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn observed(source: Option<&FileResult<Source>>) -> Option<&Source> {
    match source {
        Some(Ok(source)) => Some(source),
        Some(Err(_)) | None => None,
    }
}

impl<F> Project<F>
where F: Catalog
{
    #[must_use]
    pub fn with_catalog<'catalog>(&'catalog self, paths: &'catalog [RootedPath], packages: &'catalog [(PackageSpec, Option<EcoString>)]) -> Project<impl Catalog + 'catalog> {
        self.with_storage(CompletionCatalog { base: &self.files, paths, packages })
    }
}

impl<F> IdeWorld for Project<F>
where F: Catalog
{
    fn upcast(&self) -> &dyn World { self }

    fn files(&self) -> Vec<FileId> {
        let root = self.main.get().root();
        let mut ids = Vec::new();
        self.files.collect_files(self.main, &mut ids);
        ids.retain(|id| id.get().root() == root);
        ids.sort_by_key(|id| id.get().vpath().get_with_slash());
        ids.dedup_by_key(|id| id.get().vpath().get_with_slash());
        ids
    }

    fn packages(&self) -> &[(PackageSpec, Option<EcoString>)] { self.files.packages() }
}

// --- [FORMATTING] ----------------------------------------------------------------------

pub(crate) fn format_utf16(files: &impl Storage, file: FileId, selection: Option<Range<usize>>, style: &typstyle_core::Typstyle) -> Result<Option<Change<'static>>, TypstError> {
    let source = files.source(file).map_err(|source| TypstError::Edit { file, source })?;
    let range = selection.map(|range| byte_range(&source, range)).transpose()?.unwrap_or(0..source.text().len());
    let lines = source.lines().clone();
    let typstyle_core::partial::RangeResult { source_range, mut content } = style.format_source_range(source, range).map_err(|source| TypstError::Format { file, source })?;
    Ok(lines.text().get(source_range.clone()).and_then(|old| {
        let prefix = shared_bytes(old.chars(), content.chars());
        (prefix != old.len() || prefix != content.len()).then_some(())?;
        let suffix = shared_bytes(old.get(prefix..)?.chars().rev(), content.get(prefix..)?.chars().rev());
        let start = lines.byte_to_utf16(source_range.start + prefix)?;
        let end = lines.byte_to_utf16(source_range.end - suffix)?;
        content.truncate(content.len() - suffix);
        content.drain(..prefix);
        Some(Change::Replace { file, range: start..end, text: Cow::Owned(content) })
    }))
}

fn shared_bytes(left: impl Iterator<Item = char>, right: impl Iterator<Item = char>) -> usize { left.zip(right).map_while(|(before, after)| (before == after).then_some(before.len_utf8())).sum() }
