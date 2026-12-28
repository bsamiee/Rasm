use std::path::Path;
use std::sync::Arc;

use ecow::EcoString;
use typst::World;
use typst::foundations::Bytes;
use typst_ide::IdeWorld;
use typst_kit::files::FileStore;
use typst_library::diag::FileResult;
use typst_syntax::package::PackageSpec;
use typst_syntax::{FileId, RootedPath, Source};

use crate::files::{Files, Storage};
use crate::{Project, Sources};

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
where F: Storage {
    fn source(&self, id: FileId) -> FileResult<Source> { self.base.source(id) }

    fn file(&self, id: FileId) -> FileResult<Bytes> { self.base.file(id) }

    fn source_file(&self, id: FileId) -> (FileResult<Source>, FileResult<Bytes>) { self.base.source_file(id) }
}

// --- [CATALOGS] ------------------------------------------------------------------------

impl<F> Catalog for CompletionCatalog<'_, F>
where F: Catalog {
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) {
        let root = current.get().root();
        files.extend(self.paths.iter().filter(|path| path.root() == root).cloned().map(RootedPath::intern));
        self.base.collect_files(current, files);
    }

    fn packages(&self) -> &[(PackageSpec, Option<EcoString>)] { self.packages }
}

impl<F> Catalog for &F
where F: Catalog + ?Sized {
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) { (*self).collect_files(current, files); }

    fn packages(&self) -> &[(PackageSpec, Option<EcoString>)] { (*self).packages() }
}

impl<F> Catalog for Arc<F>
where F: Catalog + ?Sized {
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) { (**self).collect_files(current, files); }

    fn packages(&self) -> &[(PackageSpec, Option<EcoString>)] { (**self).packages() }
}

impl Catalog for FileStore<Files> {
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) { files.extend(self.loader().memory_files(current.root())); }
}

impl Catalog for Sources {
    fn collect_files(&self, _: FileId, files: &mut Vec<FileId>) { files.extend(self.available()); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<F> Project<F>
where F: Catalog {
    #[must_use]
    pub fn with_catalog<'catalog>(
        &'catalog self,
        paths: &'catalog [RootedPath],
        packages: &'catalog [(PackageSpec, Option<EcoString>)],
    ) -> Project<impl Catalog + 'catalog> {
        self.with_storage(CompletionCatalog { base: &self.files, paths, packages })
    }
}

impl<F> IdeWorld for Project<F>
where F: Catalog {
    fn upcast(&self) -> &dyn World { self }

    fn files(&self) -> Vec<FileId> {
        let root = self.main.get().root();
        let mut ids = Vec::new();
        self.files.collect_files(self.main, &mut ids);
        ids.retain(|id| id.get().root() == root);
        ids.sort_by_cached_key(|id| id.get().vpath().get_with_slash());
        ids.dedup_by_key(|id| id.get().vpath().get_with_slash());
        ids
    }

    fn packages(&self) -> &[(PackageSpec, Option<EcoString>)] { self.files.packages() }
}

pub fn siblings(files: &Files, current: FileId) -> impl Iterator<Item = RootedPath> + use<> {
    let root = current.get().root();
    let selected = current.get().vpath().parent().and_then(|path| {
        let relative = path.realize(Path::new(".")).ok()?;
        let entries = files.local_root(current, |local| local.directory.read_dir(relative))?.ok()?;
        Some((path, entries))
    });
    selected.into_iter().flat_map(move |(path, entries)| entries.filter_map(move |entry| {
        let entry = entry.ok()?;
        let kind = entry.file_type().ok()?;
        (kind.is_file() || kind.is_symlink()).then_some(())?;
        let path = path.join(&entry.file_name().into_string().ok()?).ok()?;
        Some(RootedPath::new(root.clone(), path))
    }))
}
