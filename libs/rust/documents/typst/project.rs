use core::fmt;
use std::error::Report;
use std::path::PathBuf;
use std::sync::{Arc, LazyLock};

use jiff::tz::Offset;
use jiff::{SignedDuration, ZonedDateTime};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use serde_core::Serialize;
use typst::foundations::{Binding, Bytes, Datetime, Dict, Duration, IntoValue, Module, Scope, Value, sys};
use typst::text::{Font, FontBook};
use typst::{Feature, Library, LibraryExt as _, World};
use typst_kit::diagnostics::DiagnosticWorld;
use typst_kit::files::{FileLoader, FileStore, FsRoot};
use typst_kit::fonts::FontStore;
use typst_kit::packages::SystemPackages;
use typst_library::diag::FileResult;
use typst_syntax::{FileId, Source, VirtualPath, VirtualRoot};
use typst_syntax::package::PackageSpec;
use typst_utils::LazyHash;

use crate::compilation::inputs;
use crate::files::template::Template;
use crate::files::{Files, Root, Storage, project_id};
use crate::{TypstError, fonts};

// --- [MODULES] -------------------------------------------------------------------------

pub(crate) mod editor;
mod records;
pub(crate) mod sources;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone)]
pub struct Project<F = FileStore<Files>> {
    library: Arc<LazyHash<Library>>,
    pub fonts: Arc<FontStore>,
    pub mut(self) files: F,
    pub main: FileId,
    pub now: ZonedDateTime,
}

impl<F> fmt::Debug for Project<F> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Project").field("main", &self.main).field("now", &self.now).finish_non_exhaustive()
    }
}

// --- [CONSTRUCTION] --------------------------------------------------------------------

impl Project {
    pub fn open(directory: impl Into<PathBuf>, main: VirtualPath, now: ZonedDateTime) -> FileResult<Self> {
        let root = Root::open(FsRoot::new(directory.into()))?;
        Ok(Self::new(project_id(main), Files { root: Some(root), ..Files::default() }, now))
    }

    pub fn from_package(packages: SystemPackages, spec: &PackageSpec, now: ZonedDateTime) -> Result<Self, TypstError> {
        let template = Template::open(&packages, spec)?;
        Ok(Self::new(template.main, Files { packages: Some(packages), overlay: template.instantiate()?, ..Files::default() }, now))
    }

    #[must_use]
    pub fn from_source(main: VirtualPath, source: impl AsRef<str> + Send + Sync + 'static, now: ZonedDateTime) -> Self {
        let id = project_id(main);
        Self::new(id, Files { overlay: [(id, Bytes::from_string(source))].into(), ..Files::default() }, now)
    }
}

impl<L> Project<FileStore<L>>
where L: FileLoader {
    #[must_use]
    pub fn new(main: FileId, files: L, now: ZonedDateTime) -> Self {
        static LIBRARY: LazyLock<Arc<LazyHash<Library>>> = LazyLock::new(|| {
            let library = Library::builder().with_features(Feature::all().collect()).build();
            #[cfg(feature = "diagrams")]
            let library = {
                use typst::foundations::NativeFunc as _;
                use crate::diagrams::geometry::shoal;

                let mut library = library;
                bind_system(library.global.scope_mut(), shoal::data().name, Binding::detached(shoal::func()));
                library.std = Binding::detached(library.global.clone());
                library
            };
            Arc::new(library.into())
        });
        Self { library: LIBRARY.clone(), fonts: fonts::embedded(), files: FileStore::new(files), main, now }
    }

    pub fn revise_files<R>(&mut self, edit: impl FnOnce(&mut L) -> R) -> R { revise(&mut self.files, edit) }

    pub fn dependencies(&mut self) -> (&L, impl Iterator<Item = FileId> + '_) { self.files.dependencies() }
}

fn revise<L, R>(files: &mut FileStore<L>, edit: impl FnOnce(&mut L) -> R) -> R
where L: FileLoader {
    files.reset();
    edit(files.loader_mut())
}

impl<F> Project<F> {
    #[must_use]
    pub fn from_library(library: Library, fonts: Arc<FontStore>, files: F, main: FileId, now: ZonedDateTime) -> Self {
        Self { library: Arc::new(library.into()), fonts, files, main, now }
    }

    #[must_use]
    pub fn map_storage<G>(self, map: impl FnOnce(F) -> G) -> Project<G> { Project { files: map(self.files), ..self } }

    #[must_use]
    pub fn at(&self, main: FileId) -> Project<&F> { Project { main, ..self.borrowed() } }

    #[must_use]
    pub fn with_inputs(&self, inputs: Dict) -> Project<&F> {
        let mut project = self.borrowed();
        project.replace_inputs(inputs);
        project
    }

    pub fn set_inputs<I>(&mut self, record: &I) -> Result<(), TypstError>
    where I: Serialize + ?Sized {
        inputs(record).map(|inputs| self.replace_inputs(inputs))
    }

    pub(crate) fn borrowed(&self) -> Project<&F> { self.with_storage(&self.files) }

    pub(crate) fn with_storage<G>(&self, files: G) -> Project<G> {
        Project { library: self.library.clone(), fonts: self.fonts.clone(), files, main: self.main, now: self.now.clone() }
    }

    pub fn revise_scope<R>(&mut self, edit: impl FnOnce(&mut Scope) -> R) -> R {
        self.revise_scopes(edit, |_| {})
    }

    fn replace_inputs(&mut self, inputs: Dict) { self.set_system("inputs", inputs); }

    pub(crate) fn set_system(&mut self, name: &'static str, value: impl IntoValue) {
        let binding = Binding::detached(value);
        self.revise_scopes(|scope| bind_system(scope, name, binding.clone()), |module| bind_system(module.scope_mut(), name, binding.clone()));
    }

    fn revise_scopes<R>(&mut self, edit: impl FnOnce(&mut Scope) -> R, independent: impl FnOnce(&mut Module)) -> R {
        let library = &mut **Arc::make_mut(&mut self.library);
        match library.std.read() {
            Value::Module(standard) if *standard == library.global => {
                let result = edit(library.global.scope_mut());
                _ = edit_module(&mut library.std, |module| module.clone_from(&library.global));
                result
            }
            _ => {
                _ = edit_module(&mut library.std, independent);
                edit(library.global.scope_mut())
            }
        }
    }
}

fn bind_system(scope: &mut Scope, name: &'static str, binding: Binding) {
    let bind = |system: &mut Module| {
        system.scope_mut().bind(name.into(), binding.clone());
    };
    scope.get_mut("sys").and_then(|system| edit_module(system, bind)).unwrap_or_else(|| {
        let mut system = sys::module(Dict::new());
        bind(&mut system);
        scope.bind("sys".into(), Binding::detached(system));
    });
}

fn edit_module(binding: &mut Binding, edit: impl FnOnce(&mut Module)) -> Option<()> {
    match binding.write() {
        Ok(Value::Module(module)) => edit(module),
        Ok(_) => return None,
        Err(_) => {
            let Value::Module(mut module) = binding.read().clone() else { return None };
            edit(&mut module);
            *binding = Binding::new(module, binding.span());
        }
    }
    Some(())
}

// --- [WORLD] ---------------------------------------------------------------------------

impl<F> World for Project<F>
where F: Storage {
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
where F: Storage {
    fn name(&self, id: FileId) -> String {
        match id.root() {
            VirtualRoot::Project => id.vpath().get_without_slash().to_owned(),
            VirtualRoot::Package(spec) => format!("{spec}{}", id.vpath().get_with_slash()),
        }
    }
}
