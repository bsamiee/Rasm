use core::fmt;
use std::error::Report;
use std::path::PathBuf;
use std::sync::Arc;

use jiff::tz::Offset;
use jiff::{SignedDuration, ZonedDateTime};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use typst::foundations::{Binding, Bytes, Content, Datetime, Dict, Duration, IntoValue, Output, Scope};
use typst::text::{Font, FontBook};
use typst::{Feature, Library, LibraryExt as _, World};
use typst_kit::diagnostics::DiagnosticWorld;
use typst_kit::files::{FileLoader, FsRoot};
use typst_kit::fonts::FontStore;
use typst_library::diag::{At as _, FileResult, Warned};
use typst_syntax::package::PackageSpec;
use typst_syntax::{FileId, Source, Span, VirtualPath, VirtualRoot};
use typst_utils::LazyHash;

use self::library::extend;
use crate::diagnostics::typst_error;
use crate::files::directory::Root;
use crate::files::sources::Observations;
use crate::files::template::Template;
use crate::files::{Cache, Files, Storage, project_id};
use crate::{Change, Document, Editor, Sources, TypstError, compilation, fonts};

// --- [MODULES] -------------------------------------------------------------------------

pub(crate) mod editor;
mod library;
#[cfg(feature = "stream")]
pub(crate) mod records;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone)]
pub struct Project<F = Cache<Files>> {
    library: Arc<LazyHash<Library>>,
    pub fonts: Arc<FontStore>,
    pub mut(self) files: F,
    pub main: FileId,
    pub now: ZonedDateTime,
}

impl<F> fmt::Debug for Project<F> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.debug_struct("Project").field("main", &self.main).field("now", &self.now).finish_non_exhaustive() }
}

// --- [CONSTRUCTION] --------------------------------------------------------------------

impl Project {
    pub fn open(directory: impl Into<PathBuf>, main: VirtualPath, now: ZonedDateTime) -> FileResult<Self> {
        let root = Root::open(FsRoot::new(directory.into()))?;
        Ok(Self::new(project_id(main), Files { root: Some(root), ..Files::default() }, now))
    }

    pub fn from_package(mut files: Files, spec: &PackageSpec, now: ZonedDateTime) -> Result<Self, TypstError> {
        let template = Template::open(&files, spec)?;
        let main = template.main;
        let mut overlay = template.instantiate()?;
        overlay.extend(files.overlay);
        files.overlay = overlay;
        Ok(Self::new(main, files, now))
    }

    #[must_use]
    pub fn from_source(main: VirtualPath, source: impl AsRef<str> + Send + Sync + 'static, now: ZonedDateTime) -> Self {
        let id = project_id(main);
        Self::new(id, Files { overlay: [(id, Bytes::from_string(source))].into(), ..Files::default() }, now)
    }
}

impl<L> Project<Cache<L>>
where L: FileLoader
{
    #[must_use]
    pub fn new(main: FileId, files: L, now: ZonedDateTime) -> Self {
        let library = Library::builder().with_features(Feature::all().collect()).build();
        Self::from_library(library, fonts::embedded(), Cache::new(files), main, now)
    }

    pub fn revise_files<R>(&mut self, edit: impl FnOnce(&mut L) -> R) -> R { self.files.revise(edit) }

    pub fn dependencies(&mut self) -> (&L, impl Iterator<Item = FileId> + '_) { self.files.dependencies() }
}

impl<F> Project<F> {
    #[must_use]
    pub fn from_library(library: Library, fonts: Arc<FontStore>, files: F, main: FileId, now: ZonedDateTime) -> Self { Self { library: extend(library), fonts, files, main, now } }

    pub fn revise_scope<R>(&mut self, edit: impl FnOnce(&mut Scope) -> R) -> R {
        let library = Arc::make_mut(&mut self.library);
        library::revise(library, edit, |_| {})
    }

    pub fn set_inputs(&mut self, inputs: Dict) { self.set_system("inputs", inputs); }

    pub(crate) fn set_system(&mut self, name: &'static str, value: impl IntoValue) {
        let binding = Binding::detached(value);
        let library = Arc::make_mut(&mut self.library);
        library::system(library, |scope| {
            scope.bind(name.into(), binding.clone());
        });
    }

    #[must_use]
    pub fn map_storage<G>(self, map: impl FnOnce(F) -> G) -> Project<G> { Project { files: map(self.files), ..self } }

    #[must_use]
    pub fn at(&self, main: FileId) -> Project<&F> { Project { main, ..self.borrowed() } }

    pub(crate) fn borrowed(&self) -> Project<&F> { self.with_storage(&self.files) }

    pub(crate) fn with_storage<G>(&self, files: G) -> Project<G> { Project { library: self.library.clone(), fonts: self.fonts.clone(), files, main: self.main, now: self.now.clone() } }
}

// --- [EDITING AND COMPILATION] ---------------------------------------------------------

impl<F> Project<F>
where F: Storage
{
    #[must_use]
    pub fn editor(&self) -> Project<Editor<&F>> { self.borrowed().into_editor() }

    #[must_use]
    pub fn into_editor(self) -> Project<Editor<F>> { self.map_storage(Editor::from) }

    #[cfg(feature = "ide")]
    pub fn format_utf16(&self, file: FileId, selection: Option<core::ops::Range<usize>>, style: &typstyle_core::Typstyle) -> Result<Option<Change<'static>>, TypstError> {
        crate::ide::format_utf16(&self.files, file, selection, style)
    }

    pub fn compile<T>(&self) -> Result<Document<T>, TypstError>
    where T: Output {
        let (world, result) = self.observed();
        Document::new(world, result)
    }

    pub fn compose<T>(&self, body: Content) -> Result<Document<T>, TypstError>
    where T: Output {
        let file = compilation::virtual_file(self.main, "<document>").at(Span::detached()).map_err(|errors| typst_error(Some(self), &errors))?;
        let mut project = self.editor();
        project.main = file;
        project.set_system("body", body);
        project.revise([Change::Write { file, bytes: Some(Bytes::from_string("#sys.body")) }])?;
        project.compile()
    }

    pub(crate) fn observed<T>(&self) -> (Project<Sources>, Result<Warned<T>, TypstError>)
    where T: Output {
        let observed = self.with_storage(Observations::new(&self.files, self.main));
        let result = compilation::compile(&observed);
        (observed.map_storage(Observations::finish), result)
    }

    pub fn records<T, R>(&self, mut configure: impl FnMut(&mut Project<Editor<&F>>, &R) -> Result<(), TypstError>) -> impl FnMut(R) -> (R, Result<Document<T>, TypstError>)
    where T: Output {
        move |record| {
            let result = self.configured(|project| configure(project, &record)).and_then(|project| project.compile());
            (record, result)
        }
    }

    fn configured(&self, configure: impl FnOnce(&mut Project<Editor<&F>>) -> Result<(), TypstError>) -> Result<Project<Editor<&F>>, TypstError> {
        let mut project = self.editor();
        configure(&mut project)?;
        Ok(project)
    }
}

// --- [WORLD] ---------------------------------------------------------------------------

impl<F> World for Project<F>
where F: Storage
{
    fn library(&self) -> &LazyHash<Library> { &self.library }

    fn book(&self) -> &LazyHash<FontBook> { self.fonts.book() }

    fn main(&self) -> FileId { self.main }

    fn source(&self, id: FileId) -> FileResult<Source> { self.files.source(id) }

    fn file(&self, id: FileId) -> FileResult<Bytes> { self.files.file(id) }

    fn font(&self, index: usize) -> Option<Font> { self.fonts.font(index) }

    fn today(&self, offset: Option<Duration>) -> Option<Datetime> {
        offset
            .map_or_else(
                || Ok(self.now.date()),
                |shift| SignedDuration::try_from_secs_f64(shift.seconds()).and_then(|span| self.now.timestamp().checked_add(span)).map(|instant| Offset::UTC.to_datetime(instant).date()),
            )
            .inspect_err(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), "today offset refused"))
            .ok()
            .and_then(|date| Datetime::from_ymd(i32::from(date.year()), date.month().cast_unsigned(), date.day().cast_unsigned()))
    }
}

impl<F> DiagnosticWorld for Project<F>
where F: Storage
{
    fn name(&self, id: FileId) -> String {
        match id.root() {
            VirtualRoot::Project => id.vpath().get_without_slash().to_owned(),
            VirtualRoot::Package(spec) => format!("{spec}{}", id.vpath().get_with_slash()),
        }
    }
}
